#define SCRIPT_NAME    "NX_FireButtons"
#define SCRIPT_VERSION "v0.1.0"
#include "nexus_header"

// ROOT-only visual library for the firepit HUD button atlas. COPY of NX_Playback_Buttons, firepit build.
// FIRST PASS: only the known texture is changed (DEFAULT_ATLAS -> atlas-P1-FireButton). The frame mapping
// below is still the P1 one (CUT/CONT/PAUSE/TAKE/DISCARD) and WILL be reworked for the firepit buttons
// (lit/reload, kill/discard) — see claude/spec-hud-top-firepit.md.
// 918340 LOAD: exact texture inventory name, or empty for DEFAULT_ATLAS.
// 918341 SHOW: JSON [primName, face, label], label CUT/CONT/PAUSE/TAKE/DISCARD.
// 918342 STATE: STOPPED (unused), PLAYING, PAUSED, USED or SPOILED.
// 918343 STATUS: READY/LOADED/SHOWN:label/STATE:state/UNLOADED/ERROR:reason.
// Button state is supplied by the firepit page script on 918342.
// Replies echo request id. No touches, playback commands, or timers are owned here.
integer LOAD = 918340;
integer SHOW = 918341;
integer STATE = 918342;
integer STATUS = 918343;
string DEFAULT_ATLAS = "atlas-P1-FireButton";
string START_PRIM = "P1_ACTION1";
string TAKE_PRIM = "P1_ACTION2";
string DISCARD_PRIM = "P1_ACTION3";
integer BUTTON_FACE = 1;
integer DIAGNOSTIC_CHANNEL = 918344; // Owner chat: /918344 buttons (read-only).
string gAtlas;
integer gUsed;
string gLastError;

reply(string text, key ticket)
{
    if (llSubStringIndex(text, "ERROR:") == 0 && text != gLastError)
    {
        llOwnerSay("[Button textures] " + text);
        gLastError = text;
    }
    llMessageLinked(LINK_THIS, STATUS, text, ticket);
}

integer findPrim(string name)
{
    name = llToLower(llStringTrim(name, STRING_TRIM));
    if (name == "") return 0;
    integer found;
    integer i;
    for (i = 1; i <= llGetNumberOfPrims(); ++i)
    {
        if (llToLower(llStringTrim(llGetLinkName(i), STRING_TRIM)) == name)
        {
            if (found) return 0;
            found = i;
        }
    }
    return found;
}

integer frameFor(string label)
{
    if ((label == "CUT" || label == "START")) return 0;
    if (label == "CONT") return 1;
    if (label == "PAUSE") return 2;
    if (label == "TAKE") return 3;
    if (label == "DISCARD") return 4;
    return -1;
}

integer validFace(integer link, integer face)
{
    if (link < 1 || face < 0) return FALSE;
    return face < llGetLinkNumberOfSides(link);
}

string defaultAtlas()
{
    if (llGetInventoryType(DEFAULT_ATLAS) == INVENTORY_TEXTURE) return DEFAULT_ATLAS;
    if (llGetInventoryType("atlas-P1-FireButton.png") == INVENTORY_TEXTURE) return "atlas-P1-FireButton.png";
    return "";
}

string surfaceError(string name, integer link, integer face)
{
    if (!link) return "ERROR:Missing or duplicate button prim: " + name;
    if (!validFace(link, face)) return "ERROR:" + name + " face " + (string)face
        + " is invalid; prim has " + (string)llGetLinkNumberOfSides(link) + " faces";
    return "";
}

inspectButton(string name, integer face)
{
    integer link = findPrim(name);
    string error = surfaceError(name, link, face);
    if (error != "") { llOwnerSay("[Button textures] " + error); return; }
    list texture = llGetLinkPrimitiveParams(link, [PRIM_TEXTURE, face]);
    llOwnerSay("[Button textures] " + name + " link=" + (string)link + " face=" + (string)face
        + " texture=" + llList2String(texture, 0) + " repeats=" + llList2String(texture, 1)
        + " offset=" + llList2String(texture, 2));
}

diagnose()
{
    string available = defaultAtlas();
    if (available == "") available = "MISSING";
    llOwnerSay("[Button textures] Script running; active atlas=" + gAtlas + "; available atlas=" + available);
    inspectButton(START_PRIM, BUTTON_FACE);
    inspectButton(TAKE_PRIM, BUTTON_FACE);
    inspectButton(DISCARD_PRIM, BUTTON_FACE);
}

showFrame(integer link, integer face, integer frame)
{
    // Sample the generated plaque centers, with a narrow transparent margin.
    float u = -0.2435 + (float)(frame % 2) * 0.487;
    float v = 0.287 - (float)(frame / 2) * 0.286;
    llSetLinkTextureAnim(link, 0, face, 1, 1, 0.0, 0.0, 0.0);
    llSetLinkPrimitiveParamsFast(link, [
        PRIM_TEXTURE, face, gAtlas, <0.45, 0.25, 0.0>, <u, v, 0.0>, 0.0,
        PRIM_COLOR, face, <1.0, 1.0, 1.0>, 1.0,
        PRIM_FULLBRIGHT, face, TRUE
    ]);
}

showButton(string payload, key ticket)
{
    // Check types before conversion: malformed face values must not become face 0.
    if (llJsonValueType(payload, []) != JSON_ARRAY)
    { reply("ERROR:SHOW expects [primName, face, label]", ticket); return; }
    list args = llJson2List(payload);
    if (llGetListLength(args) != 3
        || llJsonValueType(payload, [0]) != JSON_STRING
        || llJsonValueType(payload, [1]) != JSON_NUMBER
        || llJsonValueType(payload, [2]) != JSON_STRING)
    { reply("ERROR:SHOW expects [primName, face, label]", ticket); return; }
    float faceValue = (float)llList2String(args, 1);
    integer face = (integer)faceValue;
    if (faceValue != (float)face)
    { reply("ERROR:Face must be an integer", ticket); return; }
    string label = llToUpper(llStringTrim(llList2String(args, 2), STRING_TRIM));
    integer frame = frameFor(label);
    integer link = findPrim(llList2String(args, 0));
    if (frame < 0)
    { reply("ERROR:Unknown button label", ticket); return; }
    if (!validFace(link, face))
    { reply("ERROR:Missing or duplicate prim, or invalid face", ticket); return; }
    showFrame(link, face, frame);
    reply("SHOWN:" + label, ticket);
}

showState(string value, key ticket)
{
    value = llToUpper(llStringTrim(value, STRING_TRIM));
    if (value == "PLAYING" || value == "PAUSED" || value == "USED" || value == "SPOILED") gUsed = TRUE;
    if (value == "STOPPED" && gUsed) value = "USED";
    integer frame = 0;
    if (gUsed) frame = 1;
    integer takeFrame = 3;
    if (value == "PLAYING") takeFrame = 2;
    else if (value != "STOPPED" && value != "PAUSED" && value != "USED" && value != "SPOILED"
        && value != "STARTING" && value != "LOCKED")
    { reply("ERROR:Unknown button state", ticket); return; }
    integer cutLink = findPrim(START_PRIM);
    integer takeLink = findPrim(TAKE_PRIM);
    integer discardLink = findPrim(DISCARD_PRIM);
    string error = surfaceError(START_PRIM, cutLink, BUTTON_FACE);
    if (error == "") error = surfaceError(TAKE_PRIM, takeLink, BUTTON_FACE);
    if (error == "") error = surfaceError(DISCARD_PRIM, discardLink, BUTTON_FACE);
    if (error != "") { reply(error, ticket); return; }
    showFrame(cutLink, BUTTON_FACE, frame);
    showFrame(takeLink, BUTTON_FACE, takeFrame);
    showFrame(discardLink, BUTTON_FACE, 4);
    integer titleLink = findPrim("P1_TITLE");
    string titles = "atlas-hud-titres-v2";
    if (validFace(titleLink, BUTTON_FACE) && llGetInventoryType(titles) == INVENTORY_TEXTURE)
        llSetLinkPrimitiveParamsFast(titleLink, [
            PRIM_TEXTURE, BUTTON_FACE, titles, <0.5, 0.5, 0.0>, <0.25, 0.25, 0.0>, 0.0
        ]);
    if (value == "PLAYING" || value == "SPOILED" || value == "STARTING" || value == "LOCKED")
        llSetLinkPrimitiveParamsFast(cutLink, [PRIM_COLOR, BUTTON_FACE, <0.4, 0.4, 0.4>, 1.0]);
    if (value == "STOPPED" || value == "SPOILED" || value == "STARTING" || value == "LOCKED")
        llSetLinkPrimitiveParamsFast(takeLink, [PRIM_COLOR, BUTTON_FACE, <0.4, 0.4, 0.4>, 1.0]);
    reply("STATE:" + value, ticket);
}

default
{
    state_entry()
    {
        nexusBoot();
        llListen(DIAGNOSTIC_CHANNEL, "", llGetOwner(), "");
        list session = llJson2List(llLinksetDataRead("mc:chop:session"));
        gUsed = llList2Integer(session, 0) || llLinksetDataRead("mc:simple:craft_started") == "1";
        reply("READY", NULL_KEY);
    }

    link_message(integer sender, integer number, string text, key ticket)
    {
        if (number == NEXUS_MEM_REPORT) { nexusMemReport(); return; }
        if (sender != llGetLinkNumber()) return;
        if (number == 918317 && (text == "DISCARD_DONE" || text == "CRAFT_DONE") && ticket != NULL_KEY
            && llLinksetDataRead("mc:simple:craft_started") != "1")
        {
            gUsed = FALSE;
            if (gAtlas != "") showState("STOPPED", ticket);
            return;
        }
        if (number == LOAD)
        {
            if (text == "")
            {
                text = defaultAtlas();
                if (text == "")
                { reply("ERROR:Missing button atlas in ROOT inventory (atlas-P1-FireButton[.png])", ticket); return; }
            }
            if (llGetInventoryType(text) != INVENTORY_TEXTURE)
            { reply("ERROR:Texture missing from ROOT inventory: " + text, ticket); return; }
            gAtlas = text; // Failed LOAD leaves the previous atlas active.
            reply("LOADED", ticket);
            return;
        }
        if (number != SHOW && number != STATE) return;
        if (gAtlas == "" || llGetInventoryType(gAtlas) != INVENTORY_TEXTURE)
        { reply("ERROR:LOAD an inventory texture before SHOW or STATE", ticket); return; }
        if (number == SHOW) showButton(text, ticket);
        else showState(text, ticket);
    }

    listen(integer channel, string name, key source, string text)
    {
        if (channel == DIAGNOSTIC_CHANNEL && source == llGetOwner()
            && llToLower(llStringTrim(text, STRING_TRIM)) == "buttons") diagnose();
    }

    changed(integer change)
    {
        if (change & (CHANGED_OWNER | CHANGED_LINK)) { llResetScript(); return; }
        if ((change & CHANGED_INVENTORY) && gAtlas != "")
        {
            if (llGetInventoryType(gAtlas) != INVENTORY_TEXTURE)
            {
                gAtlas = "";
                reply("UNLOADED", NULL_KEY);
            }
        }
    }

    on_rez(integer parameter) { llResetScript(); }
}
